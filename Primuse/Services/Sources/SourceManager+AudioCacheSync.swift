#if os(iOS) || os(macOS)
import Foundation
import os
import PrimuseKit

/// A capacity reservation for one incoming peer-to-peer cache file. The
/// staging path lives on the cache volume so the verified file can be moved
/// into place atomically without copying a second full payload.
struct AudioCacheSyncImportReservation: Sendable {
    let id: UUID
    let songID: String
    let sourceID: String
    let filePath: String
    let cacheFileName: String
    let relativePath: String
    let stagingURL: URL
    let targetURL: URL
    let expectedByteCount: Int64
    let maximumByteCount: Int64
    private let leaseBox: OSAllocatedUnfairLock<AudioCachePathLease?>

    init(
        id: UUID,
        songID: String,
        sourceID: String,
        filePath: String,
        cacheFileName: String,
        relativePath: String,
        stagingURL: URL,
        targetURL: URL,
        expectedByteCount: Int64,
        maximumByteCount: Int64,
        lease: AudioCachePathLease
    ) {
        self.id = id
        self.songID = songID
        self.sourceID = sourceID
        self.filePath = filePath
        self.cacheFileName = cacheFileName
        self.relativePath = relativePath
        self.stagingURL = stagingURL
        self.targetURL = targetURL
        self.expectedByteCount = expectedByteCount
        self.maximumByteCount = maximumByteCount
        self.leaseBox = OSAllocatedUnfairLock(initialState: lease)
    }

    var isLeaseHeld: Bool {
        leaseBox.withLock { $0 != nil }
    }

    /// Atomically takes ownership of the path-family lease at most once so
    /// failing `finishAudioCacheSyncImport` followed by `cancelAudioCacheSyncImport`
    /// never double-releases the lease.
    func consumeLease() -> AudioCachePathLease? {
        leaseBox.withLock { stored in
            defer { stored = nil }
            return stored
        }
    }
}

enum AudioCacheSyncImportError: Error, Sendable {
    case invalidRequest
    case songChanged
    case sourceUnavailable
    case alreadyCached
    case artifactBusy
    case incomplete
}

extension SourceManager {
    /// Looks up a single song for LAN audio cache sync via the SQLite catalog
    /// without scanning an in-memory whole-library array. Falls back to
    /// `songsProvider()` only when no catalog reader is attached and in-memory
    /// songs are loaded.
    func currentSongForAudioCacheSync(
        songID: String,
        sourceID: String
    ) async -> Song? {
        if let reader = catalogReaderProvider() {
            do {
                guard let song = try await reader.song(id: songID),
                      song.sourceID == sourceID else {
                    return nil
                }
                return song
            } catch {
                plog("⚠️ Audio cache sync catalog song lookup failed: \(error.localizedDescription)")
                return nil
            }
        }
        guard librarySongsAreLoaded() else { return nil }
        return songsProvider().first(where: {
            $0.id == songID && $0.sourceID == sourceID
        })
    }

    /// Reserves the canonical cache path and enough disk/cache-budget capacity
    /// before a peer starts sending bytes. The current library row is looked
    /// up again here so a stale discovery plan cannot install into a source
    /// that was edited or removed in the meantime.
    func beginAudioCacheSyncImport(
        for requestedSong: Song,
        expectedByteCount: Int64,
        audioCacheManager: AudioCacheManager = .shared,
        cacheRootURL: URL? = nil
    ) async throws -> AudioCacheSyncImportReservation {
        guard expectedByteCount > 0,
              let currentSong = await currentSongForAudioCacheSync(
                  songID: requestedSong.id,
                  sourceID: requestedSong.sourceID
              ),
              currentSong.filePath == requestedSong.filePath,
              currentSong.fileFormat == requestedSong.fileFormat else {
            throw AudioCacheSyncImportError.invalidRequest
        }
        if currentSong.fileSize > 0 {
            do {
                try OfflineTransferSizePolicy.validate(
                    actualSize: expectedByteCount,
                    expectedSize: currentSong.fileSize
                )
            } catch {
                throw AudioCacheSyncImportError.invalidRequest
            }
        }
        guard await ensureAudioCacheScopeValidated(for: currentSong.sourceID),
              audioCacheReadsAreAllowed(for: currentSong.sourceID) else {
            throw AudioCacheSyncImportError.sourceUnavailable
        }

        let relativePath = audioCacheRelativePath(for: currentSong)
        let targetURL = cacheRootURL?.appendingPathComponent(relativePath, isDirectory: false)
            ?? audioCacheTargetURL(for: currentSong)
        if cacheRootURL == nil {
            if cachedPlaybackURL(for: currentSong) != nil {
                throw AudioCacheSyncImportError.alreadyCached
            }
        } else if audioCacheManager.downloadStore.fileURL(for: relativePath, kind: .original) != nil
            || Self.isUsableCacheFile(at: targetURL, expectedSize: currentSong.fileSize) {
            throw AudioCacheSyncImportError.alreadyCached
        }

        guard let lease = await audioCacheManager.acquirePathFamilyLease(
            path: relativePath,
            reserveBytes: 0
        ) else {
            throw AudioCacheSyncImportError.artifactBusy
        }

        do {
            let maximumByteCount = try await prepareAudioCacheSyncTransferCapacity(
                expectedSize: expectedByteCount,
                lease: lease,
                audioCacheManager: audioCacheManager
            )
            guard audioCacheReadsAreAllowed(for: currentSong.sourceID) else {
                throw AudioCacheSyncImportError.sourceUnavailable
            }

            let incomingDirectory = targetURL.deletingLastPathComponent()
            try await Task.detached(priority: .utility) {
                try FileManager.default.createDirectory(
                    at: incomingDirectory,
                    withIntermediateDirectories: true
                )
            }.value
            let stagingURL = incomingDirectory
                .appendingPathComponent("\(UUID().uuidString).cache-sync")
                .appendingPathExtension("partial")
            setOfflineAudioSnapshot(
                OfflineAudioCacheSnapshot(
                    state: .downloading,
                    progress: 0,
                    byteCount: nil,
                    errorMessage: nil
                ),
                for: currentSong.id
            )
            return AudioCacheSyncImportReservation(
                id: UUID(),
                songID: currentSong.id,
                sourceID: currentSong.sourceID,
                filePath: currentSong.filePath,
                cacheFileName: cacheFileName(for: currentSong),
                relativePath: relativePath,
                stagingURL: stagingURL,
                targetURL: targetURL,
                expectedByteCount: expectedByteCount,
                maximumByteCount: maximumByteCount,
                lease: lease
            )
        } catch {
            await audioCacheManager.releasePathFamilyLease(lease)
            throw error
        }
    }

    /// Verifies the exact peer-advertised length and installs the staging file
    /// through the same atomic path used by ordinary offline downloads.
    func finishAudioCacheSyncImport(
        _ reservation: AudioCacheSyncImportReservation,
        audioCacheManager: AudioCacheManager = .shared
    ) async throws {
        do {
            guard let currentSong = await currentSongForAudioCacheSync(
                songID: reservation.songID,
                sourceID: reservation.sourceID
            ),
                  currentSong.filePath == reservation.filePath,
                  cacheFileName(for: currentSong) == reservation.cacheFileName,
                  audioCacheReadsAreAllowed(for: reservation.sourceID) else {
                throw AudioCacheSyncImportError.songChanged
            }

            let targetAlreadyUsable = await Task.detached(priority: .utility) {
                Self.isUsableCacheFile(
                    at: reservation.targetURL,
                    expectedSize: currentSong.fileSize
                )
            }.value
            if targetAlreadyUsable {
                try? await Task.detached(priority: .utility) {
                    try FileManager.default.removeItem(at: reservation.stagingURL)
                }.value
            } else {
                try await Task.detached(priority: .utility) {
                    let attributes = try FileManager.default.attributesOfItem(
                        atPath: reservation.stagingURL.path
                    )
                    let actual = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                    guard actual == reservation.expectedByteCount else {
                        throw AudioCacheSyncImportError.incomplete
                    }
                    try Self.validateCompleteCacheFile(
                        at: reservation.stagingURL,
                        expectedSize: reservation.expectedByteCount,
                        maximumBytes: reservation.maximumByteCount
                    )
                    try Self.installCacheFile(
                        from: reservation.stagingURL,
                        to: reservation.targetURL,
                        move: true
                    )
                }.value
            }

            guard await audioCacheManager.markDownloaded(
                path: reservation.relativePath,
                byteCount: reservation.expectedByteCount,
                pinned: true
            ) else { throw CocoaError(.fileWriteUnknown) }
            setOfflineAudioSnapshot(
                OfflineAudioCacheSnapshot(
                    state: .pinned,
                    progress: nil,
                    byteCount: reservation.expectedByteCount,
                    errorMessage: nil
                ),
                for: reservation.songID
            )
            if let lease = reservation.consumeLease() {
                await audioCacheManager.releasePathFamilyLease(lease)
            }
        } catch {
            await cancelAudioCacheSyncImport(
                reservation,
                audioCacheManager: audioCacheManager
            )
            throw error
        }
    }

    func cancelAudioCacheSyncImport(
        _ reservation: AudioCacheSyncImportReservation,
        audioCacheManager: AudioCacheManager = .shared
    ) async {
        let consumedLease = reservation.consumeLease()
        try? await Task.detached(priority: .utility) {
            try FileManager.default.removeItem(at: reservation.stagingURL)
        }.value
        if let consumedLease {
            await audioCacheManager.releasePathFamilyLease(consumedLease)
        }
        if let currentSong = await currentSongForAudioCacheSync(
            songID: reservation.songID,
            sourceID: reservation.sourceID
        ) {
            if audioCacheManager === AudioCacheManager.shared {
                await refreshOfflineAudioSnapshot(for: currentSong)
            } else {
                let targetURL = reservation.targetURL
                let expectedSize = currentSong.fileSize
                let fileExists = await Task.detached(priority: .utility) {
                    Self.isUsableCacheFile(at: targetURL, expectedSize: expectedSize)
                }.value
                let snapshot = await audioCacheManager.snapshot(
                    path: reservation.relativePath,
                    fileExists: fileExists,
                    byteCount: nil
                )
                setOfflineAudioSnapshot(snapshot, for: reservation.songID)
            }
        } else {
            setOfflineAudioSnapshot(.notCached, for: reservation.songID)
        }
    }

    private func prepareAudioCacheSyncTransferCapacity(
        expectedSize: Int64,
        lease: AudioCachePathLease,
        audioCacheManager: AudioCacheManager
    ) async throws -> Int64 {
        if audioCacheManager === AudioCacheManager.shared {
            return try await prepareOfflineTransferCapacity(
                expectedSize: expectedSize,
                lease: lease,
                respectsConfiguredCacheLimit: false
            )
        }
        let availableDiskBytes = Self.availableAudioCacheDiskBytes()
        let minimum = OfflineTransferSizePolicy.minimumAllowedBytes(
            expectedSize: expectedSize
        )
        let requiredCapacity = expectedSize > 0 ? expectedSize : max(1, minimum)
        let approval = await audioCacheManager.approveTransferReservation(
            lease,
            expectedSize: expectedSize,
            physicalAvailableBytes: availableDiskBytes,
            minimumRequiredBytes: requiredCapacity,
            respectsConfiguredCacheLimit: false
        )
        let maximum: Int64
        switch approval {
        case .approved(let approved):
            maximum = approved
        case .invalidLease:
            throw AutomaticOfflineTransferDeferralError.artifactLeased
        case .insufficientCapacity(let available):
            throw OfflineTransferValidationError.insufficientCapacity(
                required: requiredCapacity,
                available: available
            )
        }
        guard maximum > 0, maximum >= requiredCapacity else {
            throw OfflineTransferValidationError.insufficientCapacity(
                required: requiredCapacity,
                available: maximum
            )
        }
        return maximum
    }
}
#endif
