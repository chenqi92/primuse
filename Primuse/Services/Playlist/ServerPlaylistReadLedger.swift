import CryptoKit
import Foundation
import PrimuseKit

/// 自动刷新时哪些服务端歌单不必再读明细。
///
/// 记的是每个歌单上一次「明细整份读全、并且整份落到了镜像上」的那一刻:它在服务端清单里的指纹、落好的镜像的摘要、时间。
/// 下一次自动刷新时四样都对得上才跳过:同一个源、同一个账号与地址;清单那一行一个字没变;本机的镜像还是当时落下去的那份
/// (被删、被改、曲库重建、从 iCloud 换来另一份都会对不上);没超过期限。
///
/// 飞牛在歌单里换歌、调顺序时清单里的更新时间动不动,没有证实过,所以再像没变也只信 `maximumAge` 那么久。
/// 用户等不及时把这个源重新扫描一次,收尾照旧整份读。
actor ServerPlaylistReadLedger {
    static let shared = ServerPlaylistReadLedger(
        url: FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("server_playlist_reads.json")
    )

    static let maximumAge: TimeInterval = 12 * 60 * 60

    /// 本机的一张镜像歌单此刻的样子。
    struct Mirror: Equatable, Sendable {
        let name: String
        let description: String?
        let cover: String?
        let hasDedicatedCover: Bool
        let memberIDs: [String]

        var digest: String {
            var hasher = SHA256()
            func add(_ text: String?) {
                hasher.update(data: Data("\(text?.utf8.count ?? -1):".utf8))
                if var text { text.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) } }
            }
            for text in [name, description, cover, hasDedicatedCover ? "1" : "0"] { add(text) }
            for id in memberIDs { add(id) }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct Entry: Codable, Equatable {
        var fingerprint: String
        var mirror: String
        /// `Date.timeIntervalSinceReferenceDate`。
        var readAt: TimeInterval
        /// 镜像里还有对不上的曲目时,那一刻曲库的记号(见 `MusicLibrary.serverPlaylistMatchingState`);全对上的为 nil。
        var gapsAt: String?
    }

    private struct SourceRecord: Codable, Equatable {
        var scope: String
        var playlists: [String: Entry]
    }

    private let url: URL
    private var loaded: [String: SourceRecord]?
    /// 写过几次盘(测试用)。
    private(set) var writeCount = 0

    init(url: URL) { self.url = url }

    /// 这几张没变过的:服务端歌单 id → 清单里的指纹。
    @MainActor
    func unchangedPlaylists(of source: MusicSource, scope: String, library: MusicLibrary, now: Date) async -> [String: String] {
        await unchanged(
            sourceID: source.id, scope: scope, mirrors: library.serverPlaylistMirrors(sourceID: source.id),
            now: now.timeIntervalSinceReferenceDate, matchingState: { await library.serverPlaylistMatchingState() }
        )
    }

    /// 一轮落完之后记下。`applied` 之外的(这次没读全、没落全的)不留,下一次照常读。
    @MainActor
    func recordApplied(
        _ applied: [String: ServerPlaylistMirror.AppliedMirror], snapshot: ServerPlaylistSnapshot,
        source: MusicSource, scope: String, library: MusicLibrary, readAt: Date
    ) async {
        let mirrors = library.serverPlaylistMirrors(sourceID: source.id)
        let reads = applied.compactMap { id, applied -> Read? in
            guard let fingerprint = snapshot.indexFingerprints[id], let mirror = mirrors[applied.localID] else { return nil }
            return Read(id: id, fingerprint: fingerprint, mirror: mirror, hasGaps: applied.hasGaps)
        }
        await record(
            reads, stillUnchanged: snapshot.unchangedPlaylistIDs, sourceID: source.id, scope: scope,
            readAt: readAt.timeIntervalSinceReferenceDate, matchingState: { await library.serverPlaylistMatchingState() }
        )
    }

    private struct Read: Sendable {
        let id: String
        let fingerprint: String
        let mirror: Mirror
        let hasGaps: Bool
    }

    private func unchanged(
        sourceID: String, scope: String, mirrors: [String: Mirror], now: TimeInterval,
        matchingState: @Sendable () async -> String?
    ) async -> [String: String] {
        guard let record = records()[sourceID], record.scope == scope else { return [:] }
        var result: [String: String] = [:]
        var current: String?
        var hasAsked = false
        for (id, entry) in record.playlists where Self.isFresh(entry, now: now) {
            let localID = ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: id)
            guard let mirror = mirrors[localID], mirror.digest == entry.mirror else { continue }
            if let gapsAt = entry.gapsAt {
                if !hasAsked {
                    hasAsked = true
                    current = await matchingState()
                }
                guard gapsAt == current else { continue }
            }
            result[id] = entry.fingerprint
        }
        return result
    }

    private func record(
        _ reads: [Read], stillUnchanged: Set<String>, sourceID: String, scope: String, readAt: TimeInterval,
        matchingState: @Sendable () async -> String?
    ) async {
        let state = reads.contains(where: \.hasGaps) ? await matchingState() : nil
        var next = records()
        var playlists = next[sourceID].flatMap { $0.scope == scope ? $0.playlists : nil } ?? [:]
        playlists = playlists.filter { stillUnchanged.contains($0.key) }
        for read in reads {
            // 对不上的那几首看不出曲库是哪一刻的:这一张下次照常读。
            guard !read.hasGaps || state != nil else { continue }
            playlists[read.id] = Entry(
                fingerprint: read.fingerprint, mirror: read.mirror.digest, readAt: readAt, gapsAt: read.hasGaps ? state : nil
            )
        }
        next[sourceID] = playlists.isEmpty ? nil : SourceRecord(scope: scope, playlists: playlists)
        // 别的源过了期的不再有用;删掉的源也从这里出去。
        next = next.compactMapValues { record in
            let fresh = record.playlists.filter { Self.isFresh($0.value, now: readAt) }
            return fresh.isEmpty ? nil : SourceRecord(scope: record.scope, playlists: fresh)
        }
        guard next != records() else { return }
        loaded = next
        writeCount += 1
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
        } catch {
            plog("⚠️ Server playlists: read ledger not saved \(LogRedactionPolicy.errorSummary(error))")
        }
    }

    /// 时钟往回拨过的(读取时间在将来)也不算数。
    private static func isFresh(_ entry: Entry, now: TimeInterval) -> Bool {
        let age = now - entry.readAt
        return age >= 0 && age < maximumAge
    }

    private func records() -> [String: SourceRecord] {
        if let loaded { return loaded }
        let saved = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: SourceRecord].self, from: $0) } ?? [:]
        loaded = saved
        return saved
    }
}

extension MusicLibrary {
    /// 这个源此刻的镜像歌单,键是本机的歌单 id;删掉的不在里面,只是隐藏的还在。
    func serverPlaylistMirrors(sourceID: String) -> [String: ServerPlaylistReadLedger.Mirror] {
        let prefix = ServerPlaylistIdentity.playlistIDPrefix(sourceID: sourceID)
        var mirrors: [String: ServerPlaylistReadLedger.Mirror] = [:]
        for playlist in allPlaylists where !playlist.isDeleted && playlist.id.hasPrefix(prefix) {
            mirrors[playlist.id] = ServerPlaylistReadLedger.Mirror(
                name: playlist.name, description: playlist.descriptionText, cover: playlist.coverArtPath,
                hasDedicatedCover: playlist.hasDedicatedCoverArt, memberIDs: rawSongIDs(forPlaylist: playlist.id)
            )
        }
        return mirrors
    }

    /// 曲库里能拿来对歌单曲目的内容是哪一份:歌增、删、改名、换了一份曲库都会变。目录答不了时为 nil。
    func serverPlaylistMatchingState() async -> String? {
        guard let host = catalogHost, await host.catchUpWithQueuedWrites(), let catalog = host.mirror.caughtUpCatalog else { return nil }
        return await Task.detached(priority: .utility) { () -> String? in
            guard let key = try? catalog.discoveryTableKey(), let identity = key.identity else { return nil }
            return "\(LogRedactionPolicy.digest(identity)).\(key.revision)"
        }.value
    }
}

extension SourceManager {
    /// `unchanged`:没变过的歌单在清单里的指纹。源做不到只读一部分明细、或者一张都没有时,照旧整份读。
    func fetchServerPlaylists(
        for source: MusicSource, unchanged: [String: String], progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot? {
        guard !unchanged.isEmpty,
              let connector = connector(for: source) as? any UnchangedServerPlaylistSkippingConnector else {
            return try await fetchServerPlaylists(for: source, progress: progress)
        }
        return try await connector.fetchServerPlaylists(isUnchanged: { unchanged[$0] == $1 }, progress: progress)
    }
}

extension RoutedFnMusicConnector: UnchangedServerPlaylistSkippingConnector {
    func fetchServerPlaylists(
        isUnchanged: @escaping ServerPlaylistUnchangedCheck,
        progress: @escaping ServerPlaylistProgress
    ) async throws -> ServerPlaylistSnapshot {
        try await routing.withRead { connector in
            guard let provider = connector as? any UnchangedServerPlaylistSkippingConnector else {
                throw SourceError.connectionFailed("Server playlist connector unavailable")
            }
            return try await provider.fetchServerPlaylists(isUnchanged: isUnchanged, progress: progress)
        }
    }
}
