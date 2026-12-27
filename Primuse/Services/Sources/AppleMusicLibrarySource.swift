#if os(macOS)
import Foundation
import CryptoKit
import iTunesLibrary
import PrimuseKit

/// Reads songs from the user's local Apple Music / iTunes library via
/// `iTunesLibrary.framework`. macOS-only — gated by the
/// `com.apple.security.assets.music.read-only` sandbox entitlement and the
/// `NSAppleMusicUsageDescription` privacy prompt (first `connect()` call
/// triggers the system prompt; user denial surfaces as `SourceError.connectionFailed`).
///
/// Stable identity strategy: the persistent ID Apple ships in the library
/// blob is treated as our `filePath`, so a moved-on-disk track keeps the
/// same Song row across rescans. `localURL(for:)` resolves the persistent
/// ID back to a file URL through an in-actor cache populated during scan.
actor AppleMusicLibrarySource: ExistingSongAwareScanningConnector {
    let sourceID: String

    private var library: ITLibrary?
    /// persistentID (hex string) → on-disk URL, populated during scan so
    /// `localURL(for:)` can answer playback resolution without reopening
    /// the whole library every time.
    private var locationCache: [String: AppleMusicLocalAsset] = [:]
    private var externalVolumeLeases: [LocalSecurityScopeLease] = []
    private var scopesRefreshedAt: ContinuousClock.Instant?

    init(sourceID: String) {
        self.sourceID = sourceID
    }

    func connect() async throws {
        if library != nil { return }
        do {
            library = try ITLibrary(apiVersion: "1.1", options: .lazyLoadData)
        } catch {
            throw SourceError.connectionFailed(
                String(
                    format: String(localized: "apple_music_library_access_failed_format"),
                    error.localizedDescription
                )
            )
        }
    }

    func disconnect() async {
        library = nil
        locationCache.removeAll()
        for lease in externalVolumeLeases {
            lease.revokeImmediately()
        }
        externalVolumeLeases.removeAll()
        scopesRefreshedAt = nil
    }

    /// 资料库放在外置硬盘上时,沙盒只让读用户授权过的文件夹:借用本地音乐源里已有的授权。要把所有本地源的
    /// 书签解一遍,所以只在扫描开始和有歌读不到时找。推出硬盘时授权已经还掉,重新接上后要再借一次。
    private func borrowExternalVolumeScopes() {
        scopesRefreshedAt = .now
        externalVolumeLeases.removeAll { !$0.isActive }
        var seenPaths = Set(externalVolumeLeases.map { $0.url.standardizedFileURL.path })
        let candidateSourceIDs = LocalBookmarkStore.storedSourceIDs.union([sourceID])
        for candidateID in candidateSourceIDs {
            guard let refs = LocalBookmarkStore.resolveReferences(sourceID: candidateID, refreshStaleBookmarks: false) else {
                continue
            }
            for ref in refs {
                let candidates = [ref.isDirectory ? ref.url : nil, ref.folderURL].compactMap { $0 }
                for folderURL in candidates {
                    let stdPath = folderURL.standardizedFileURL.path
                    guard !LocalVolumeEventLog.shared.isVolumeUnmounting(forRootPaths: [stdPath]),
                          seenPaths.insert(stdPath).inserted else { continue }
                    let started = folderURL.startAccessingSecurityScopedResource()
                    let lease = LocalSecurityScopeLease(
                        sourceID: sourceID,
                        url: folderURL,
                        usesPrimaryScope: started
                    )
                    LocalFileSourceVolumeRegistry.shared.registerLease(lease)
                    externalVolumeLeases.append(lease)
                }
            }
        }
    }

    /// 读不到多半是硬盘重新接上了或者刚授权了文件夹:重新借一次授权再试。成批读不到时不必每首都借。
    private func readableURL(of asset: AppleMusicLocalAsset) throws -> URL {
        do {
            return try asset.validatedURL()
        } catch let reason as AppleMusicLocalAssetError where reason == .unreadable || reason == .unavailable {
            if let last = scopesRefreshedAt, last.duration(to: .now) < .seconds(10) { throw reason }
            borrowExternalVolumeScopes()
            return try asset.validatedURL()
        }
    }

    private func cacheValidatedLocations(_ validated: [String: AppleMusicLocalAsset]) {
        for (key, asset) in validated {
            locationCache[key] = asset
        }
    }

    private struct SnapshotMediaItem: Sendable {
        let pidKey: String
        let asset: AppleMusicLocalAsset
        let title: String
        let albumTitle: String?
        let artistName: String?
        let albumArtist: String?
        let trackNumber: Int
        let discNumber: Int
        let totalTimeMilliseconds: Int
        let fileSize: UInt64
        let bitrate: Int
        let sampleRate: Int
        let genre: String
        let year: Int
        let modifiedDate: Date?
        let addedDate: Date?
    }

    // MARK: - SongScanningConnector

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await scanSongs(from: path, existingSongs: [])
    }

    func scanSongs(
        from path: String,
        existingCatalog: ScanExistingSongsFromCatalog, scanStartedAt _: Date
    ) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let start = existingCatalog.start
        var idsByPath: [String: String] = [:]
        idsByPath.reserveCapacity(start.ids.count)
        for pos in start.ids.indices where idsByPath[start.paths[pos]] == nil {
            idsByPath[start.paths[pos]] = start.ids[pos]
        }
        return try await scanSongsImpl(from: path) { [idsByPath] pidKey in
            guard let id = idsByPath[pidKey] else { return nil }
            return existingCatalog.startSong(id)
        }
    }

    func scanSongs(
        from path: String,
        existingSongs: [Song], scanStartedAt _: Date = Date()
    ) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let sourceID = self.sourceID
        let existingByPath = Dictionary(
            existingSongs.filter { $0.sourceID == sourceID }.map { ($0.filePath, $0) },
            uniquingKeysWith: { existing, _ in existing }
        )
        return try await scanSongsImpl(from: path) { existingByPath[$0] }
    }

    private func scanSongsImpl(
        from path: String,
        existingByPath: @escaping @Sendable (String) -> Song?
    ) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        try await connect()
        borrowExternalVolumeScopes()
        guard let library else {
            throw AppleMusicLocalAssetError.libraryUnavailable
        }
        // A retained ITLibrary snapshot otherwise keeps importing files that
        // Music.app has removed or replaced since the previous scan.
        guard library.reloadData() else { throw AppleMusicLocalAssetError.libraryUnavailable }
        let snapshots: [SnapshotMediaItem] = library.allMediaItems.compactMap { item in
            // Songs only — skip podcasts, audiobooks, video, voice memos, …
            guard item.mediaKind == .kindSong else { return nil }
            return SnapshotMediaItem(
                pidKey: persistentKey(item.persistentID),
                asset: Self.localAsset(for: item),
                title: item.title,
                albumTitle: item.album.title,
                artistName: item.artist?.name,
                albumArtist: item.album.albumArtist,
                trackNumber: item.trackNumber,
                discNumber: item.album.discNumber,
                totalTimeMilliseconds: item.totalTime,
                fileSize: item.fileSize,
                bitrate: item.bitrate,
                sampleRate: item.sampleRate,
                genre: item.genre,
                year: item.year,
                modifiedDate: item.modifiedDate,
                addedDate: item.addedDate
            )
        }
        let sourceID = self.sourceID
        let activeLeases = self.externalVolumeLeases
        locationCache.removeAll(keepingCapacity: true)

        return AsyncThrowingStream { continuation in
            let worker = Task.detached(priority: .utility) { [self] in
                defer { _ = activeLeases }
                var skipped: [AppleMusicLocalAssetError: Int] = [:]
                var retainedUnavailableCount = 0
                var externalUnreadableRoots = Set<String>()
                var validatedAssets: [String: AppleMusicLocalAsset] = [:]
                do {
                    for (offset, item) in snapshots.enumerated() {
                        if offset.isMultiple(of: 128) { try Task.checkCancellation() }
                        let url: URL
                        do {
                            url = try autoreleasepool { try item.asset.validatedURL() }
                        } catch let reason as AppleMusicLocalAssetError {
                            skipped[reason, default: 0] += 1
                            if reason == .unreadable, let rawPath = item.asset.url?.path, rawPath.hasPrefix("/Volumes/") {
                                let parts = rawPath.split(separator: "/", maxSplits: 3)
                                if parts.count >= 2 { externalUnreadableRoots.insert("/\(parts[0])/\(parts[1])") }
                            }
                            // An unmounted disk or a revoked permission must not
                            // erase an existing song's library and playlist identity.
                            if reason == .unavailable || reason == .unreadable,
                               let existing = existingByPath(item.pidKey) {
                                retainedUnavailableCount += 1
                                continuation.yield(ConnectorScannedSong(
                                    song: existing,
                                    displayName: existing.title,
                                    titleMetadataInspected: false
                                ))
                            }
                            continue
                        } catch {
                            continue
                        }

                        validatedAssets[item.pidKey] = item.asset
                        let format = AudioFormat.from(fileExtension: url.pathExtension) ?? .m4a
                        let displayName = item.title.isEmpty ? url.lastPathComponent : item.title
                        let song = Song(
                            id: self.songID(sourceID: sourceID, path: item.pidKey),
                            title: displayName,
                            albumTitle: item.albumTitle,
                            artistName: item.artistName ?? item.albumArtist,
                            albumArtistName: AlbumGroupingPolicy.resolvedAlbumArtistName(
                                albumArtistName: item.albumArtist,
                                trackArtistName: item.artistName
                            ),
                            trackNumber: item.trackNumber > 0 ? item.trackNumber : nil,
                            discNumber: item.discNumber > 0 ? item.discNumber : nil,
                            duration: TimeInterval(item.totalTimeMilliseconds) / 1000.0,
                            fileFormat: format,
                            filePath: item.pidKey,
                            sourceID: sourceID,
                            fileSize: Int64(item.fileSize),
                            bitRate: item.bitrate > 0 ? item.bitrate : nil,
                            sampleRate: item.sampleRate > 0 ? item.sampleRate : nil,
                            genre: item.genre.isEmpty ? nil : item.genre,
                            year: item.year > 0 ? item.year : nil,
                            lastModified: item.modifiedDate,
                            dateAdded: item.addedDate ?? Date()
                        )
                        continuation.yield(ConnectorScannedSong(
                            song: song,
                            displayName: displayName,
                            titleMetadataInspected: false
                        ))
                    }
                    await self.cacheValidatedLocations(validatedAssets)
                    if !skipped.isEmpty {
                        let summary = skipped.sorted { $0.key.rawValue < $1.key.rawValue }
                            .map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: " ")
                        let extInfo = externalUnreadableRoots.isEmpty ? "" : " externalVolumes=\(externalUnreadableRoots.sorted())"
                        plog("Apple Music local asset validation: \(summary) retainedUnavailable=\(retainedUnavailableCount)\(extInfo)")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in worker.cancel() }
        }
    }

    // MARK: - MusicSourceConnector

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let stream = try await scanSongs(from: path)
        return AsyncThrowingStream { continuation in
            let worker = Task.detached(priority: .utility) {
                do {
                    for try await scanned in stream {
                        try Task.checkCancellation()
                        continuation.yield(
                            RemoteFileItem(
                                name: scanned.displayName,
                                path: scanned.song.filePath,
                                isDirectory: false,
                                size: scanned.song.fileSize,
                                modifiedDate: scanned.song.lastModified
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in worker.cancel() }
        }
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        // ITLibrary has no folder hierarchy — the user-facing browser uses
        // the indexed library tables directly. Listing returns empty so
        // generic browsers (ConnectorDirectoryBrowserView) degrade gracefully.
        return []
    }

    func localURL(for path: String) async throws -> URL {
        if let cached = locationCache[path] {
            if let url = try? readableURL(of: cached) { return url }
            locationCache.removeValue(forKey: path)
        }
        // Cache miss (e.g. first play after relaunch, before a fresh scan).
        // Reopen the library and look up by persistent ID once.
        try await connect()
        guard let library else {
            throw AppleMusicLocalAssetError.libraryUnavailable
        }
        guard library.reloadData() else { throw AppleMusicLocalAssetError.libraryUnavailable }
        for item in library.allMediaItems where persistentKey(item.persistentID) == path {
            let asset = Self.localAsset(for: item)
            let url = try readableURL(of: asset)
            locationCache[path] = asset
            return url
        }
        throw AppleMusicLocalAssetError.unavailable
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let url = try await localURL(for: path)
        let activeLeases = externalVolumeLeases
        return AsyncThrowingStream { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                defer { _ = activeLeases }
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let chunkSize = 64 * 1024
                    while true {
                        try Task.checkCancellation()
                        let data = try autoreleasepool { try handle.read(upToCount: chunkSize) } ?? Data()
                        if data.isEmpty { break }
                        continuation.yield(data)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in worker.cancel() }
        }
    }

    func streamingURL(for path: String) async throws -> URL? {
        try await localURL(for: path)
    }

    func imageURL(for path: String) async throws -> URL? { nil }

    // MARK: - Helpers

    nonisolated static func localAsset(for item: ITLibMediaItem) -> AppleMusicLocalAsset {
        AppleMusicLocalAsset(
            url: item.location,
            isSong: item.mediaKind == .kindSong,
            isFileLocation: item.locationType == .file,
            isProtected: item.isDRMProtected
        )
    }

    private nonisolated func persistentKey(_ id: NSNumber) -> String {
        String(format: "%016llx", id.uint64Value)
    }

    private nonisolated func songID(sourceID: String, path: String) -> String {
        let digest = SHA256.hash(data: Data("\(sourceID):\(path)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
