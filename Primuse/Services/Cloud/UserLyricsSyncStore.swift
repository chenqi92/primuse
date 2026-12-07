import CryptoKit
import Foundation
import PrimuseKit

extension Notification.Name {
    static let primuseUserLyricsSyncDidChange = Notification.Name("primuse.userLyricsSyncDidChange")
}

/// 跨设备（iPhone / iPad / Mac / Apple TV）同步用户调好的单曲歌词与单曲歌词时间偏移。
///
/// - 磁盘上每首歌独立一个 JSON 文件，内存只常驻轻量索引头（不常驻歌词压缩字节与整库歌曲数组）；
/// - 非 Apple Music 跨端源直接按确定性的 `songID` 落盘；
/// - Apple Music 在不同设备可能呈现 `i.*`、媒体库 persistent ID 或目录 ID，通过签名索引在播放/打开编辑器时按需 O(1) 物化。
@MainActor
final class UserLyricsSyncStore {
    static let shared = UserLyricsSyncStore(directory: defaultDirectory())

    private static let legacySeedDoneKey = "primuse.userLyricsSync.legacySeeded.v1"
    private static let recentSongHintLimit = 128
    private static let maxMaterializedAliasesPerSong = 8

    private struct StoredEnvelope: Codable, Sendable {
        var record: UserLyricsSyncRecord
        var needsUpload: Bool
        // crash-pattern: allow song-id-collection-property bounded to <= 8 local alias IDs of a single user-edited song
        var materializedSongIDs: Set<String>
        /// 音乐源在本机单独关闭 iCloud 同步（或对应通道关闭）期间收到的远端更新，暂存不套用，重开同步后再合并落盘。
        var parkedRemote: UserLyricsSyncRecord? = nil
    }

    private struct Header {
        var id: String
        var signature: UserLyricsSyncSongSignature
        var documentKind: UserLyricsDocumentState.Kind?
        var documentUpdatedAt: TimeInterval?
        var offset: UserLyricsOffsetState?
        var needsUpload: Bool
        var hasParkedRemote: Bool
        // crash-pattern: allow song-id-collection-property bounded to <= 8 local alias IDs of a single user-edited song
        var materializedSongIDs: Set<String>
    }

    private let directory: URL
    private let assets: MetadataAssetStore
    private let defaults: UserDefaults
    #if !os(tvOS)
    private let offsetStore: SpokenWordTranscriptOffsetStore
    #endif
    private let isDefaultInstance: Bool

    private var didLoad = false
    private var headersByID: [String: Header] = [:]
    private var recordIDBySongID: [String: String] = [:]
    private var appleMusicIDsByAlbumKey: [String: Set<String>] = [:]
    private var appleMusicIDsByLooseKey: [String: Set<String>] = [:]
    private var recentSignaturesByID: [String: UserLyricsSyncSongSignature] = [:]
    private var recentPodcastEpisodeIDs: Set<String> = []
    private var recentSongOrder: [String] = []
    private var isSeedingLegacy = false

    private weak var library: MusicLibrary?
    private weak var sourcesStore: SourcesStore?

    #if os(tvOS)
    init(
        directory: URL,
        assets: MetadataAssetStore = .shared,
        defaults: UserDefaults = .standard,
        isDefaultInstance: Bool? = nil
    ) {
        self.directory = directory
        self.assets = assets
        self.defaults = defaults
        self.isDefaultInstance = isDefaultInstance ?? (directory == Self.defaultDirectory())
    }
    #else
    init(
        directory: URL,
        assets: MetadataAssetStore = .shared,
        defaults: UserDefaults = .standard,
        offsetStore: SpokenWordTranscriptOffsetStore = .shared,
        isDefaultInstance: Bool? = nil
    ) {
        self.directory = directory
        self.assets = assets
        self.defaults = defaults
        self.offsetStore = offsetStore
        self.isDefaultInstance = isDefaultInstance ?? (directory == Self.defaultDirectory())
    }
    #endif

    private static func defaultDirectory() -> URL {
        #if os(tvOS)
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse/UserLyricsSync", isDirectory: true)
        #else
        FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse/UserLyricsSync", isDirectory: true)
        #endif
    }

    func attach(library: MusicLibrary, sourcesStore: SourcesStore) {
        self.library = library
        self.sourcesStore = sourcesStore
        loadIfNeeded()
        #if !os(tvOS)
        library.onUsable { [weak self] in
            Task { @MainActor [weak self] in
                await self?.seedLegacyLocalEditsIfNeeded()
            }
        }
        #endif
    }

    // MARK: - 歌曲上下文记忆与按需物化

    func rememberSong(_ song: Song) {
        if recentSignaturesByID[song.id] == nil {
            recentSongOrder.append(song.id)
            if recentSongOrder.count > Self.recentSongHintLimit {
                let evicted = recentSongOrder.removeFirst()
                recentSignaturesByID.removeValue(forKey: evicted)
                recentPodcastEpisodeIDs.remove(evicted)
            }
        }
        recentSignaturesByID[song.id] = UserLyricsSyncSongSignature(song: song)
        if PodcastPlaybackSong.isEpisode(song) {
            recentPodcastEpisodeIDs.insert(song.id)
        } else {
            recentPodcastEpisodeIDs.remove(song.id)
        }
    }

    /// 播放或打开歌词编辑器前调用：记住曲目签名，并在命中跨端记录（尤其 Apple Music 异构 ID）时即时落盘。
    func prepareForSong(_ song: Song) async {
        loadIfNeeded()
        rememberSong(song)
        guard let header = matchingHeader(for: song),
              canSyncViaICloudNow(header.signature),
              !header.materializedSongIDs.contains(song.id),
              let envelope = try? readEnvelope(id: header.id) else {
            return
        }
        await materialize(envelope, toSongID: song.id)
    }

    #if !os(tvOS)
    /// 「歌词时间」同步读取路径：O(1) 检查并物化单曲偏移，不涉及磁盘歌词大文件解码。
    func noteSongAndMaterializeOffsetIfNeeded(_ song: Song) {
        loadIfNeeded()
        rememberSong(song)
        guard let header = matchingHeader(for: song),
              canSyncViaICloudNow(header.signature),
              let offset = header.offset else { return }
        if !header.materializedSongIDs.contains(song.id) {
            offsetStore.applySyncedMusicDelay(offset.delay, forSongID: song.id)
        }
    }
    #endif

    // MARK: - 本机修改记录

    func recordLocalDocumentChange(songID: String, state: UserLyricsDocumentState?) {
        guard isDefaultInstance else { return }
        loadIfNeeded()
        guard let state, isSongRecordableForSync(songID: songID) else { return }
        let signature = makeSignature(forSongID: songID)
        let targetID = existingRecordID(for: signature) ?? UserLyricsSyncPolicy.recordID(for: signature)
        let previousEnvelope = try? readEnvelope(id: targetID)
        let existing = previousEnvelope?.record
        let clock = UserLyricsSyncPolicy.nextClock(after: existing, now: Date(timeIntervalSince1970: state.updatedAt))
        var stampedState = state
        stampedState.updatedAt = clock

        let candidate = UserLyricsSyncRecord(
            id: targetID,
            signature: signature,
            document: stampedState,
            offset: existing?.offset
        )
        let merged = existing.map { UserLyricsSyncPolicy.merged($0, candidate) } ?? candidate
        var materialized = headersByID[targetID]?.materializedSongIDs ?? []
        materialized.insert(songID)
        do {
            try writeEnvelope(StoredEnvelope(
                record: merged,
                needsUpload: true,
                materializedSongIDs: materialized,
                parkedRemote: previousEnvelope?.parkedRemote
            ))
            if canSyncViaICloudNow(merged.signature) {
                notifyChanged(keys: [merged.id])
            }
        } catch {
            plog("⚠️ UserLyricsSync: failed to persist local document change: \(error.localizedDescription)")
        }
    }

    #if !os(tvOS)
    func recordLocalMusicOffset(delay: TimeInterval, forLyricsItemKey itemKey: String) {
        guard isDefaultInstance else { return }
        let prefix = "lyrics:"
        guard itemKey.hasPrefix(prefix) else { return }
        let songID = String(itemKey.dropFirst(prefix.count))
        guard !songID.isEmpty, isSongRecordableForSync(songID: songID) else { return }
        loadIfNeeded()

        let signature = makeSignature(forSongID: songID)
        let targetID = existingRecordID(for: signature) ?? UserLyricsSyncPolicy.recordID(for: signature)
        let previousEnvelope = try? readEnvelope(id: targetID)
        let existing = previousEnvelope?.record
        let normalizedDelay = SpokenWordTranscriptOffsetPolicy.normalized(delay)
        if existing == nil, normalizedDelay == 0 { return }
        if existing?.offset?.delay == normalizedDelay { return }

        let clock = UserLyricsSyncPolicy.nextClock(after: existing)
        let candidate = UserLyricsSyncRecord(
            id: targetID,
            signature: signature,
            document: existing?.document,
            offset: UserLyricsOffsetState(delay: normalizedDelay, updatedAt: clock)
        )
        let merged = existing.map { UserLyricsSyncPolicy.merged($0, candidate) } ?? candidate
        var materialized = headersByID[targetID]?.materializedSongIDs ?? []
        materialized.insert(songID)
        do {
            try writeEnvelope(StoredEnvelope(
                record: merged,
                needsUpload: true,
                materializedSongIDs: materialized,
                parkedRemote: previousEnvelope?.parkedRemote
            ))
            if canSyncViaICloudNow(merged.signature) {
                notifyChanged(keys: [merged.id])
            }
        } catch {
            plog("⚠️ UserLyricsSync: failed to persist local offset change: \(error.localizedDescription)")
        }
    }
    #endif

    // MARK: - CloudKit 同步接口

    func syncRecordIDs(pendingOnly: Bool) -> [String] {
        loadIfNeeded()
        return headersByID.values
            .filter { (!pendingOnly || $0.needsUpload) && canSyncViaICloudNow($0.signature) }
            .map(\.id)
            .sorted()
    }

    func recordIDs(forSourceID sourceID: String) -> [String] {
        loadIfNeeded()
        guard !sourceID.isEmpty else { return [] }
        return headersByID.values
            .filter { resolvedSourceID(for: $0.signature) == sourceID }
            .map(\.id)
            .sorted()
    }

    func syncRecord(for id: String) throws -> UserLyricsSyncRecord? {
        loadIfNeeded()
        guard headersByID[id] != nil else { return nil }
        let record = try readEnvelope(id: id).record
        guard canSyncViaICloudNow(record.signature) else {
            return nil
        }
        return record
    }

    /// 同步落盘远端记录（保证 CloudKit 游标推进前已持久化），并异步物化歌词缓存。
    /// 若该曲目所属音乐源在本机单独关闭了 iCloud 同步（或对应通道关闭），仅暂存到 `parkedRemote`，不套用到本机。
    @discardableResult
    func applyRemote(_ remote: UserLyricsSyncRecord) throws -> Bool {
        loadIfNeeded()
        guard UserLyricsSyncPolicy.isValidRecordID(remote.id),
              !isPermanentlyLocalSource(remote.signature) else { return false }
        let localEnvelope = try? readEnvelope(id: remote.id)
        guard canSyncViaICloudNow(remote.signature) else {
            let mergedParked = localEnvelope?.parkedRemote.map { UserLyricsSyncPolicy.merged($0, remote) } ?? remote
            let parkedEnvelope = StoredEnvelope(
                record: localEnvelope?.record ?? UserLyricsSyncRecord(id: remote.id, signature: remote.signature),
                needsUpload: localEnvelope?.needsUpload ?? false,
                materializedSongIDs: localEnvelope?.materializedSongIDs ?? [],
                parkedRemote: mergedParked
            )
            try writeEnvelope(parkedEnvelope)
            return false
        }
        return try mergeAndMaterializeRemote(remote, into: localEnvelope)
    }

    /// 当单个音乐源重新开启 iCloud 同步，或 `音乐源` / `歌单` 通道重新开启时：
    /// 合并暂存的远端记录并落盘，同时返回需要补传到 iCloud 的记录 ID 列表。
    @discardableResult
    func reconcileSyncAvailability(forSourceID sourceID: String? = nil, pendingOnly: Bool = true) -> [String] {
        loadIfNeeded()
        let matchingHeaders = headersByID.values.filter { header in
            if let sourceID, resolvedSourceID(for: header.signature) != sourceID { return false }
            return canSyncViaICloudNow(header.signature)
        }
        var keysToUpload = Set<String>()
        for header in matchingHeaders {
            if header.hasParkedRemote,
               let envelope = try? readEnvelope(id: header.id),
               let parked = envelope.parkedRemote {
                var clearedParked = envelope
                clearedParked.parkedRemote = nil
                let baseLocal: StoredEnvelope? = envelope.record.isEmpty ? nil : clearedParked
                if (try? mergeAndMaterializeRemote(parked, into: baseLocal)) == true {
                    keysToUpload.insert(header.id)
                }
            }
            if let refreshed = headersByID[header.id],
               !refreshed.signature.songID.isEmpty || refreshed.documentKind != nil || refreshed.offset != nil {
                if let latest = try? readEnvelope(id: refreshed.id), !latest.record.isEmpty {
                    if !pendingOnly || latest.needsUpload {
                        keysToUpload.insert(refreshed.id)
                    }
                }
            }
        }
        return keysToUpload.sorted()
    }

    private func mergeAndMaterializeRemote(
        _ remote: UserLyricsSyncRecord,
        into localEnvelope: StoredEnvelope?
    ) throws -> Bool {
        let validLocalRecord = localEnvelope?.record.isEmpty == false ? localEnvelope?.record : nil
        let merged = validLocalRecord.map { UserLyricsSyncPolicy.merged($0, remote) } ?? remote
        let localWins = merged != remote
        let documentChangedFromLocal = merged.document != validLocalRecord?.document
        let offsetChangedFromLocal = merged.offset != validLocalRecord?.offset

        var materialized = localEnvelope?.materializedSongIDs ?? []
        if documentChangedFromLocal || offsetChangedFromLocal {
            materialized.removeAll()
        }
        let targetSongIDs = immediateTargetSongIDs(
            for: merged.signature,
            previouslyMaterialized: localEnvelope?.materializedSongIDs ?? []
        )
        #if !os(tvOS)
        if let offset = merged.offset {
            for songID in targetSongIDs {
                offsetStore.applySyncedMusicDelay(offset.delay, forSongID: songID)
            }
        }
        #endif
        let stored = StoredEnvelope(
            record: merged,
            needsUpload: localWins || (localEnvelope?.needsUpload == true && merged == validLocalRecord),
            materializedSongIDs: materialized,
            parkedRemote: nil
        )
        try writeEnvelope(stored)

        if !targetSongIDs.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for songID in targetSongIDs {
                    if let latest = try? self.readEnvelope(id: merged.id) {
                        await self.materialize(latest, toSongID: songID)
                    }
                }
            }
        }
        return stored.needsUpload
    }

    func acknowledgeUpload(_ sent: UserLyricsSyncRecord) throws {
        loadIfNeeded()
        guard var envelope = try? readEnvelope(id: sent.id),
              envelope.record == sent else { return }
        envelope.needsUpload = false
        try writeEnvelope(envelope)
    }

    // MARK: - 升级首次补传（兼容 1.13.1 / 1.15.0 已调好的本地歌词与偏移）

    #if !os(tvOS)
    private func seedLegacyLocalEditsIfNeeded() async {
        guard isDefaultInstance,
              !isSeedingLegacy,
              !defaults.bool(forKey: Self.legacySeedDoneKey),
              let library else { return }
        isSeedingLegacy = true
        defer { isSeedingLegacy = false }

        let stems = await Task.detached(priority: .utility) { [assets] in
            assets.candidateLegacyUserLyricsStems()
        }.value
        let offsetSongIDs = offsetStore.allMusicOffsetSongIDs()

        if stems.isEmpty && offsetSongIDs.isEmpty {
            defaults.set(true, forKey: Self.legacySeedDoneKey)
            return
        }

        guard let matchedSongs = await resolveCatalogSongs(
            matchingHashedStems: stems,
            explicitSongIDs: offsetSongIDs,
            library: library
        ) else {
            library.retryWhenTheCatalogMayAnswer { [weak self] in
                Task { @MainActor [weak self] in await self?.seedLegacyLocalEditsIfNeeded() }
            }
            return
        }
        guard !Task.isCancelled else { return }

        var seededKeys: [String] = []
        for song in matchedSongs {
            rememberSong(song)
            guard !PodcastPlaybackSong.isEpisode(song) else { continue }
            let signature = UserLyricsSyncSongSignature(song: song)
            guard !isPermanentlyLocalSource(signature) else { continue }
            let docState = await assets.exportableUserLyricsState(forSongID: song.id)
            let delay = offsetStore.effectiveDelay(for: song)
            let offsetState = delay != 0
                ? UserLyricsOffsetState(delay: delay, updatedAt: Date().timeIntervalSince1970)
                : nil
            guard docState != nil || offsetState != nil else { continue }

            let id = existingRecordID(for: signature) ?? UserLyricsSyncPolicy.recordID(for: signature)
            let previousEnvelope = try? readEnvelope(id: id)
            let existing = previousEnvelope?.record.isEmpty == false ? previousEnvelope?.record : nil
            let candidate = UserLyricsSyncRecord(id: id, signature: signature, document: docState, offset: offsetState)
            let merged = existing.map { UserLyricsSyncPolicy.merged($0, candidate) } ?? candidate
            guard merged != existing else { continue }
            var materialized = headersByID[id]?.materializedSongIDs ?? []
            materialized.insert(song.id)
            if (try? writeEnvelope(StoredEnvelope(
                record: merged,
                needsUpload: true,
                materializedSongIDs: materialized,
                parkedRemote: previousEnvelope?.parkedRemote
            ))) != nil, canSyncViaICloudNow(merged.signature) {
                seededKeys.append(id)
            }
        }

        defaults.set(true, forKey: Self.legacySeedDoneKey)
        if !seededKeys.isEmpty {
            plog("☁️ UserLyricsSync: seeded \(seededKeys.count) existing user-adjusted lyrics record(s)")
            notifyChanged(keys: Array(Set(seededKeys)).sorted())
        }
    }

    private func resolveCatalogSongs(
        matchingHashedStems stems: Set<String>,
        explicitSongIDs: Set<String>,
        library: MusicLibrary
    ) async -> [Song]? {
        guard let reader = await library.catalogReaderCaughtUp() else { return nil }
        do {
            let uniqueRowids = try await reader.read(qos: .utility) { catalog -> [Int32] in
                let (rowids, _) = try catalog.readingOneVersion { view -> [Int32] in
                    var remainingStems = stems
                    var targetRowids: [Int32] = []
                    if !explicitSongIDs.isEmpty {
                        let headers = try view.songHeaders(ids: explicitSongIDs, in: .everything)
                        for header in headers {
                            targetRowids.append(header.rowid)
                            let hash = SHA256.hash(data: Data(header.id.utf8)).map { String(format: "%02x", $0) }.joined()
                            remainingStems.remove(hash)
                        }
                    }
                    guard !remainingStems.isEmpty else { return Array(Set(targetRowids)) }
                    try view.forEachSongHeaderNewestFirst(.everything) { header in
                        let hash = SHA256.hash(data: Data(header.id.utf8)).map { String(format: "%02x", $0) }.joined()
                        if remainingStems.remove(hash) != nil {
                            targetRowids.append(header.rowid)
                            if targetRowids.count >= 500 || remainingStems.isEmpty {
                                return false
                            }
                        }
                        return true
                    }
                    return Array(Set(targetRowids))
                }
                return rowids
            }
            guard !uniqueRowids.isEmpty else { return [] }
            return try await reader.songs(rowids: uniqueRowids).compactMap { $0 }
        } catch {
            return nil
        }
    }
    #endif

    // MARK: - 内部存储与索引

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let envelope = try? JSONDecoder().decode(StoredEnvelope.self, from: data),
                  UserLyricsSyncPolicy.isValidRecordID(envelope.record.id) else {
                continue
            }
            indexHeader(from: envelope)
        }
    }

    private func materialize(_ envelope: StoredEnvelope, toSongID songID: String) async {
        var applied = true
        if let document = envelope.record.document {
            applied = await assets.applySyncedUserLyrics(document, forSongID: songID)
        }
        #if !os(tvOS)
        if let offset = envelope.record.offset {
            offsetStore.applySyncedMusicDelay(offset.delay, forSongID: songID)
        }
        #endif
        guard applied, var latest = try? readEnvelope(id: envelope.record.id) else { return }
        if !latest.materializedSongIDs.contains(songID) {
            if latest.materializedSongIDs.count >= Self.maxMaterializedAliasesPerSong,
               let arbitrary = latest.materializedSongIDs.first(where: { $0 != latest.record.signature.songID }) {
                latest.materializedSongIDs.remove(arbitrary)
            }
            latest.materializedSongIDs.insert(songID)
            try? writeEnvelope(latest)
        }
    }

    private func immediateTargetSongIDs(
        for signature: UserLyricsSyncSongSignature,
        previouslyMaterialized: Set<String>
    ) -> Set<String> {
        var ids = previouslyMaterialized
        if !signature.songID.isEmpty {
            ids.insert(signature.songID)
        }
        #if !os(tvOS)
        if let playing = AppServices.shared.playerService.currentSong {
            if playing.id == signature.songID || signature.matchesAppleMusic(playing) {
                ids.insert(playing.id)
            }
        }
        #endif
        for cachedSig in recentSignaturesByID.values where signature.matchesAppleMusic(cachedSig) {
            ids.insert(cachedSig.songID)
        }
        return ids
    }

    private func matchingHeader(for song: Song) -> Header? {
        if let id = recordIDBySongID[song.id], let header = headersByID[id] {
            return header
        }
        guard song.sourceID == AppleMusicLibraryIdentity.sourceID else { return nil }
        let sig = UserLyricsSyncSongSignature(song: song)
        var candidateIDs: Set<String> = []
        if let albumKey = sig.appleMusicAlbumMatchKey, let ids = appleMusicIDsByAlbumKey[albumKey] {
            candidateIDs.formUnion(ids)
        }
        if candidateIDs.isEmpty, let looseKey = sig.appleMusicLooseMatchKey, let ids = appleMusicIDsByLooseKey[looseKey] {
            candidateIDs.formUnion(ids)
        }
        return candidateIDs
            .compactMap { headersByID[$0] }
            .filter { $0.signature.matchesAppleMusic(song) }
            .max { ($0.documentUpdatedAt ?? 0, $0.offset?.updatedAt ?? 0) < ($1.documentUpdatedAt ?? 0, $1.offset?.updatedAt ?? 0) }
    }

    private func existingRecordID(for signature: UserLyricsSyncSongSignature) -> String? {
        if let id = recordIDBySongID[signature.songID] { return id }
        let canonical = UserLyricsSyncPolicy.recordID(for: signature)
        return headersByID[canonical] != nil ? canonical : nil
    }

    private func makeSignature(forSongID songID: String) -> UserLyricsSyncSongSignature {
        if let hinted = recentSignaturesByID[songID] {
            return hinted
        }
        if let song = knownSong(forSongID: songID) {
            return UserLyricsSyncSongSignature(song: song)
        }
        if let id = recordIDBySongID[songID], let existing = headersByID[id]?.signature {
            return existing
        }
        return UserLyricsSyncSongSignature(songID: songID)
    }

    private func knownSong(forSongID songID: String) -> Song? {
        #if !os(tvOS)
        if let current = AppServices.shared.playerService.currentSong, current.id == songID {
            return current
        }
        #endif
        return library?.storedSong(id: songID)
    }

    private func isSongRecordableForSync(songID: String) -> Bool {
        if recentPodcastEpisodeIDs.contains(songID) { return false }
        if let song = knownSong(forSongID: songID), PodcastPlaybackSong.isEpisode(song) { return false }
        return !isPermanentlyLocalSource(makeSignature(forSongID: songID))
    }

    private func resolvedSourceID(for signature: UserLyricsSyncSongSignature) -> String {
        if !signature.sourceID.isEmpty { return signature.sourceID }
        if let hinted = recentSignaturesByID[signature.songID], !hinted.sourceID.isEmpty {
            return hinted.sourceID
        }
        if let song = knownSong(forSongID: signature.songID) {
            return song.sourceID
        }
        return ""
    }

    /// 纯本机目录（如本地文件夹、系统音乐库导入）永不参与跨设备同步。
    private func isPermanentlyLocalSource(_ signature: UserLyricsSyncSongSignature) -> Bool {
        let sourceID = resolvedSourceID(for: signature)
        guard !sourceID.isEmpty, sourceID != AppleMusicLibraryIdentity.sourceID else { return false }
        guard let source = sourcesStore?.source(id: sourceID) else { return false }
        return MusicSourceCloudSyncPolicy.isDeviceLocal(source)
    }

    /// 当前时刻是否允许通过 iCloud 收发该曲目的歌词修改：
    /// - 遵循全局 `iCloud 同步` 总开关；
    /// - 遵循单个音乐源编辑页里的 `iCloud 同步` 开关（`sourcesStore.syncsViaICloud` / `isCloudSyncEligible`）；
    /// - 非 Apple Music 自建音乐源同时遵循 `设置 › iCloud 同步 › 音乐源` 通道开关；本机仅停用显示（`isEnabled == false`）不影响同步。
    func canSyncViaICloudNow(_ signature: UserLyricsSyncSongSignature) -> Bool {
        guard CloudSyncChannel.isMasterEnabled(defaults: defaults) else { return false }
        if isPermanentlyLocalSource(signature) { return false }
        let sourceID = resolvedSourceID(for: signature)
        guard !sourceID.isEmpty else { return true }
        if sourceID == AppleMusicLibraryIdentity.sourceID {
            return sourcesStore?.syncsViaICloud(sourceID) ?? true
        }
        guard CloudSyncChannel.isEnabled(.sources, defaults: defaults) else { return false }
        guard let sourcesStore else { return true }
        guard sourcesStore.syncsViaICloud(sourceID) else { return false }
        guard let source = sourcesStore.source(id: sourceID) else { return true }
        return !source.isDeleted && sourcesStore.isCloudSyncEligible(source)
    }

    private func fileURL(id: String) -> URL {
        let stem = String(id.dropFirst(UserLyricsSyncRecord.prefix.count))
        return directory.appendingPathComponent(stem).appendingPathExtension("json")
    }

    private func readEnvelope(id: String) throws -> StoredEnvelope {
        let data = try Data(contentsOf: fileURL(id: id))
        let envelope = try JSONDecoder().decode(StoredEnvelope.self, from: data)
        guard envelope.record.id == id else { throw CocoaError(.fileReadCorruptFile) }
        return envelope
    }

    private func writeEnvelope(_ envelope: StoredEnvelope) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(envelope)
        try data.write(to: fileURL(id: envelope.record.id), options: .atomic)
        indexHeader(from: envelope)
    }

    private func indexHeader(from envelope: StoredEnvelope) {
        let id = envelope.record.id
        if let old = headersByID[id] {
            if recordIDBySongID[old.signature.songID] == id {
                recordIDBySongID.removeValue(forKey: old.signature.songID)
            }
            for materializedID in old.materializedSongIDs where recordIDBySongID[materializedID] == id {
                recordIDBySongID.removeValue(forKey: materializedID)
            }
            if let key = old.signature.appleMusicAlbumMatchKey {
                appleMusicIDsByAlbumKey[key]?.remove(id)
            }
            if let key = old.signature.appleMusicLooseMatchKey {
                appleMusicIDsByLooseKey[key]?.remove(id)
            }
        }
        let sig = envelope.record.signature
        let header = Header(
            id: id,
            signature: sig,
            documentKind: envelope.record.document?.kind,
            documentUpdatedAt: envelope.record.document?.updatedAt,
            offset: envelope.record.offset,
            needsUpload: envelope.needsUpload,
            hasParkedRemote: envelope.parkedRemote != nil,
            materializedSongIDs: envelope.materializedSongIDs
        )
        headersByID[id] = header
        if !sig.songID.isEmpty {
            recordIDBySongID[sig.songID] = id
        }
        for materializedID in envelope.materializedSongIDs {
            recordIDBySongID[materializedID] = id
        }
        if let key = sig.appleMusicAlbumMatchKey {
            appleMusicIDsByAlbumKey[key, default: []].insert(id)
        }
        if let key = sig.appleMusicLooseMatchKey {
            appleMusicIDsByLooseKey[key, default: []].insert(id)
        }
    }

    private func notifyChanged(keys: [String]) {
        guard !keys.isEmpty else { return }
        NotificationCenter.default.post(
            name: .primuseUserLyricsSyncDidChange,
            object: self,
            userInfo: ["keys": keys]
        )
    }
}
