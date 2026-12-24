#if os(tvOS)
import Foundation
import PrimuseKit

/// 正在放的这首歌记着的封面存在本机、那个文件却没了(电视的封面放在 Caches 里,系统空间紧时会清):从它自己的文件里
/// 读回来,同一张才放回去,曲库的这一行不改。别处的卡片照旧先找同专辑的、再在线搜,不为一整面墙去读文件。
/// 该不该读、试过没成的由 `MissingCoverRecoveryLane` 记着,和 iPhone、Mac 一样。
@MainActor
enum TVMissingCoverRecovery {
    static let sharedLane = MissingCoverRecoveryLane()

    /// - Parameter conditions: 变了就值得把没读成的马上再试一次。
    static func recover(
        for song: Song, in library: MusicLibrary, conditions: String,
        assets: MetadataAssetStore = .shared, lane: MissingCoverRecoveryLane = TVMissingCoverRecovery.sharedLane,
        read: @escaping @Sendable () async throws -> EmbeddedCoverSearch
    ) async {
        guard let reference = song.coverArtFileName, StoredArtworkOrigin.resolve(reference) != nil,
              let contentID = StoredArtworkOrigin.contentID(reference),
              await assets.storedCover(named: reference) == nil, !Task.isCancelled else { return }
        let replacement = MissingLocalCoverPolicy.Replacement.onlySameImage(contentID: contentID)
        _ = await lane.recover(reference: reference, from: MissingCoverFile(song), conditions: conditions) {
            let started = Date()
            let outcome: MissingCoverRecoveryLane.Outcome
            do {
                switch try await read() {
                case .found(let data):
                    if let cover = EmbeddedCoverImage(data), replacement.accepts(cover) {
                        let restoration = await library.restoreMissingCover(
                            cover, named: reference, for: song, accepting: replacement, store: assets
                        )
                        outcome = restoration == .restored ? .recovered(data) : .failed
                    } else {
                        outcome = .absent
                    }
                case .absent:
                    outcome = .absent
                case .incomplete:
                    outcome = .outOfReach
                }
            } catch {
                outcome = PlainHTTPClient.isInterruptedExchange(error) ? .interrupted : .failed
                if !Task.isCancelled { plog("🖼️ TV missing cover: '\(song.title)' read failed: \(error.localizedDescription)") }
            }
            if case .recovered = outcome {
                plog(String(format: "🖼️ TV missing cover: '%@' restored in %.2fs", song.title, Date().timeIntervalSince(started)))
            }
            return outcome
        }
    }

    /// 读文件里放标签的那一小段,最多 `MissingLocalCoverPolicy.maximumFetchedBytes`。
    nonisolated static func embeddedCover(
        of song: Song, source: MusicSource, credential: SourceCredential?
    ) async throws -> EmbeddedCoverSearch {
        let pool = TVMetadataReaderPool(source: source, credential: credential)
        do {
            let search: EmbeddedCoverSearch
            if let url = await pool.localURL(path: song.filePath) {
                let data = try await ArtworkFetchService.embeddedAlbumCover(for: song, at: url)
                search = data.map(EmbeddedCoverSearch.found) ?? .absent
            } else {
                let reader = try await pool.reader(path: song.filePath, size: song.fileSize)
                search = try await ArtworkFetchService.searchEmbeddedCover(
                    for: song, upTo: MissingLocalCoverPolicy.maximumFetchedBytes
                ) { offset, length in
                    try Task.checkCancellation()
                    return try await reader.read(offset: offset, length: length)
                }
            }
            await pool.closeAll()
            return search
        } catch {
            await pool.closeAll()
            throw error
        }
    }
}

@MainActor
extension TVStore {
    func recoverMissingCover(for song: Song, source: MusicSource) async {
        let readingMode = MetadataReadingMode.resolve(
            storedValue: UserDefaults.standard.string(forKey: MetadataBackfillExecutionPolicy.readingModeDefaultsKey),
            legacyFastEnabled: UserDefaults.standard.bool(
                forKey: MetadataBackfillExecutionPolicy.highPerformanceAfterScanDefaultsKey
            )
        )
        let thermal = ProcessInfo.processInfo.thermalState
        guard readingMode.readsAutomatically, thermal != .serious, thermal != .critical,
              TVMetadataReaderPool.canRead(source), !song.isStreamDescriptor, !song.isDiscImageTrack,
              MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(song.fileFormat) else { return }
        let bundle = credentialBundle
        await TVMissingCoverRecovery.recover(for: song, in: library, conditions: String(sourcesRevision)) {
            let credential = TVCredentialStore.credential(for: source, bundle: bundle)
            return try await TVMissingCoverRecovery.embeddedCover(of: song, source: source, credential: credential)
        }
    }
}
#endif
